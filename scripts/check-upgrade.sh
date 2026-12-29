#!/usr/bin/env bash
# check-upgrade.sh [--local|--docker <container>]: the release path check. It installs the previous
# version, runs ALTER EXTENSION ... UPDATE, and requires the result to match a fresh install of the
# default version: the same member objects, function definitions, ACLs and comments. A previous
# full script lives at the top level or in previous/ (0.1.0 moved there in 0.2.0, so the stage
# contract reads only the default version). The extension files must already be installed
# (make install, or a copy of every version script into the server's extension directory).
set -uo pipefail
cd "$(dirname "$0")/.."

mode=local
container=""
case "${1:-}" in
    --local) shift ;;
    --docker) mode=docker; container=${2:?usage: check-upgrade.sh [--local|--docker <container>]}; shift 2 ;;
    *) echo "usage: check-upgrade.sh [--local|--docker <container>]" >&2; exit 2 ;;
esac

run() {
    if [ "$mode" = docker ]; then
        docker exec -i -u postgres "$container" psql -X -q -v ON_ERROR_STOP=1 "$@"
    else
        psql -X -q -v ON_ERROR_STOP=1 "$@"
    fi
}

default_version=$(sed -n "s/^default_version[[:space:]]*=[[:space:]]*'\([^']*\)'.*/\1/p" pg_index_waste.control | head -1)
[ -n "$default_version" ] || { echo "check-upgrade.sh: no default_version in the control file" >&2; exit 1; }

previous=""
for f in pg_index_waste--*.sql previous/pg_index_waste--*.sql; do
    [ -e "$f" ] || continue
    v=${f##*/}; v=${v#pg_index_waste--}; v=${v%.sql}
    [ "$v" = "$default_version" ] && continue
    case "$v" in *--*) continue ;; esac
    previous=$v
done

db="pgd_upgrade_$$"
fresh="pgd_fresh_$$"
cleanup() {
    run -d postgres -c "DROP DATABASE IF EXISTS $db WITH (FORCE)" >/dev/null 2>&1 || true
    run -d postgres -c "DROP DATABASE IF EXISTS $fresh WITH (FORCE)" >/dev/null 2>&1 || true
}
# One line per extension member: its identity, and for a function its definition, ACL and comment;
# for a table its ACL, comment and column list.
shape() {
    run -d "$1" -tA <<'SQL'
SELECT pg_describe_object(d.classid, d.objid, 0) || ' | ' ||
       coalesce(CASE WHEN d.classid = 'pg_proc'::regclass
                     THEN md5(pg_get_functiondef(d.objid)) || ' ' || coalesce((SELECT proacl::text FROM pg_proc WHERE oid = d.objid), '')
                     WHEN d.classid = 'pg_class'::regclass
                     THEN coalesce((SELECT relacl::text FROM pg_class WHERE oid = d.objid), '') || ' ' ||
                          coalesce((SELECT string_agg(attname || ':' || format_type(atttypid, atttypmod) || ':' || attnotnull, ',' ORDER BY attnum)
                                      FROM pg_attribute WHERE attrelid = d.objid AND attnum > 0 AND NOT attisdropped), '')
                END, '') || ' | ' ||
       coalesce(obj_description(d.objid, d.classid::regclass::text), '')
  FROM pg_depend d
  JOIN pg_extension e ON e.oid = d.refobjid
 WHERE d.refclassid = 'pg_extension'::regclass AND d.deptype = 'e' AND e.extname = 'pg_index_waste'
 ORDER BY 1;
SQL
}
trap cleanup EXIT

run -d postgres -c "DROP DATABASE IF EXISTS $db WITH (FORCE)" >/dev/null 2>&1 || true
run -d postgres -c "CREATE DATABASE $db" >/dev/null || exit 1

if [ -n "$previous" ]; then
    run -d "$db" -c "CREATE EXTENSION pg_index_waste VERSION '$previous'" >/dev/null || exit 1
    run -d "$db" -c "ALTER EXTENSION pg_index_waste UPDATE TO '$default_version'" >/dev/null || exit 1
    got=$(run -d "$db" -tAc "SELECT extversion FROM pg_extension WHERE extname = 'pg_index_waste'")
    [ "$got" = "$default_version" ] || { echo "upgrade left $got, expected $default_version" >&2; exit 1; }
    run -d postgres -c "CREATE DATABASE $fresh" >/dev/null || exit 1
    run -d "$fresh" -c "CREATE EXTENSION pg_index_waste" >/dev/null || exit 1
    up=$(shape "$db"); new=$(shape "$fresh")
    [ -n "$new" ] || { echo "the fresh install has no members" >&2; exit 1; }
    if [ "$up" != "$new" ]; then
        echo "upgraded $previous differs from a fresh $default_version:" >&2
        diff <(printf '%s\n' "$up") <(printf '%s\n' "$new") >&2
        exit 1
    fi
    echo "  upgraded $previous to $default_version; members, definitions, ACLs and comments match a fresh install"
else
    run -d "$db" -c "CREATE EXTENSION pg_index_waste" >/dev/null || exit 1
    run -d "$db" -c "DROP EXTENSION pg_index_waste" >/dev/null || exit 1
    run -d "$db" -c "CREATE EXTENSION pg_index_waste" >/dev/null || exit 1
    got=$(run -d "$db" -tAc "SELECT extversion FROM pg_extension WHERE extname = 'pg_index_waste'")
    [ "$got" = "$default_version" ] || { echo "reinstall left $got, expected $default_version" >&2; exit 1; }
    echo "  first release: install, drop and reinstall at $default_version"
fi
