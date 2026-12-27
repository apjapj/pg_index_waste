#!/usr/bin/env bash
# bench-overhead.sh: what one read of pg_index_waste costs, with the fixture stated.
#
# The fixture. N tables, each with one plain B-tree index and no constraint. The indexes have no
# scans, so every one is a review candidate. The fixture creates and drops its own exact names.
#
# The self-check. The fixture must produce at least N `index_waste()` rows whose index names are
# `iw_bench_i_*` before anything is timed. A benchmark that does not check its own fixture is how a
# quiet database gets timed and called a result.
#
# Usage:
#   ./scripts/bench-overhead.sh --force
#   ./scripts/bench-overhead.sh --rows=20 --repeat=15 --force
#   ./scripts/bench-overhead.sh --keep --force
#
# Needs a database with pg_index_waste installed and permission to create tables.
set -uo pipefail
cd "$(dirname "$0")/.."

PSQL=${PSQL:-psql}
PGDATABASE=${PGDATABASE:-postgres}
export PGDATABASE
rows=10
repeat=20
keep=0
force=0
prefix=iw_bench
while [ "$#" -gt 0 ]; do
    case "$1" in
        --rows=*)   rows="${1#*=}" ;;
        --repeat=*) repeat="${1#*=}" ;;
        --keep)     keep=1 ;;
        --force)    force=1 ;;
        -h|--help)  sed -n '2,23p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) printf 'unknown argument: %s\n' "$1" >&2; exit 2 ;;
    esac
    shift
done
case "$rows$repeat" in ''|*[!0-9]*) echo "rows and repeat must be positive integers" >&2; exit 2 ;; esac
[ "$rows" -gt 0 ] && [ "$repeat" -gt 0 ] || { echo "rows and repeat must be positive integers" >&2; exit 2; }
if [ "$force" -ne 1 ]; then
    echo "  This script creates and drops tables and indexes named ${prefix}_* in $PGDATABASE." >&2
    echo "  Run it against a scratch database, or pass --force to confirm." >&2
    exit 2
fi

q() { "$PSQL" -X -q -v ON_ERROR_STOP=1 -At -d "$PGDATABASE" -c "$1"; }
if [ "$(q "SELECT count(*) FROM pg_extension WHERE extname='pg_index_waste'")" != 1 ]; then
    echo "  pg_index_waste is not installed in $PGDATABASE" >&2
    exit 1
fi

drop_fixture() {
    "$PSQL" -X -q -v ON_ERROR_STOP=1 -d "$PGDATABASE" >/dev/null 2>&1 <<SQL
DO \$do\$
DECLARE i int;
BEGIN
  FOR i IN 1..$rows LOOP
    EXECUTE format('DROP TABLE IF EXISTS ${prefix}_t_%s CASCADE', i);
  END LOOP;
END
\$do\$;
SQL
}
drop_fixture
"$PSQL" -X -q -v ON_ERROR_STOP=1 -d "$PGDATABASE" >/dev/null <<SQL
DO \$do\$
DECLARE i int;
BEGIN
  FOR i IN 1..$rows LOOP
    EXECUTE format('CREATE TABLE ${prefix}_t_%s (id integer)', i);
    EXECUTE format('CREATE INDEX ${prefix}_i_%s ON ${prefix}_t_%s (id)', i, i);
  END LOOP;
END
\$do\$;
SQL

seen=$(q "SELECT count(*) FROM public.index_waste() WHERE index_name LIKE '${prefix}_i_%'")
if [ "${seen:-0}" -lt "$rows" ]; then
    echo "  fixture wrong: index_waste() returned ${seen:-?} of at least $rows fixture findings; refusing to time" >&2
    drop_fixture
    exit 1
fi

median_ms() {
    sort -n | awk '
        { a[NR] = $1 }
        END {
            if (NR == 0) { print "?"; exit }
            if (NR % 2) { printf "%.2f", a[(NR+1)/2] }
            else        { printf "%.2f", (a[NR/2] + a[NR/2+1]) / 2 }
        }'
}
time_sql() {
    sql=${1%;}
    tmp=$(mktemp)
    { echo '\timing on'; for _ in $(seq 1 "$repeat"); do printf '%s;\n' "$sql"; done; } \
        | "$PSQL" -X -A -t -d "$PGDATABASE" 2>/dev/null \
        | grep '^Time:' | sed 's/^Time: //; s/ ms$//' > "$tmp"
    n=$(wc -l < "$tmp")
    if [ "$n" -ne "$repeat" ]; then
        echo "  expected $repeat timings, got $n; refusing to report a median" >&2
        rm -f "$tmp"
        return 1
    fi
    median_ms < "$tmp"
    rm -f "$tmp"
}

version=$(q "SELECT current_setting('server_version')")
printf '\n  \033[1mpg_index_waste read-overhead benchmark\033[0m\n'
printf '  server %s, database %s, median of %s calls\n' "$version" "$PGDATABASE" "$repeat"
printf '  fixture: %s tables with one zero-scan B-tree index each\n\n' "$rows"

reader=$(time_sql 'SELECT count(*) FROM public.index_waste()') || { drop_fixture; exit 1; }
text=$(time_sql 'SELECT count(*) FROM public.index_waste_text()') || { drop_fixture; exit 1; }
baseline=$(time_sql 'SELECT count(*) FROM pg_catalog.pg_stat_user_indexes') || { drop_fixture; exit 1; }
printf '  index_waste()           %8s ms\n' "$reader"
printf '  index_waste_text()      %8s ms\n' "$text"
printf '  pg_stat_user_indexes    %8s ms\n' "$baseline"

if [ "$keep" -ne 1 ]; then
    drop_fixture
    echo "  fixture removed"
else
    echo "  fixture kept: ${prefix}_*"
fi
