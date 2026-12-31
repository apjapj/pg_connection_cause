#!/usr/bin/env bash
# bench-overhead.sh: what one read of pg_connection_cause costs, beside a hand-written baseline.
#
# Why this exists. Stage 4 needs a benchmark with a stated fixture and a self-check, not a number
# asserted in a document. The fixture is a set of real idle sessions opened with dblink; they close
# with the psql session whether the timing succeeds or fails.
#
# What is measured. The median of N calls to connection_cause() and connection_cause_text(), plus a
# hand-written count over pg_stat_activity. The baseline answers a smaller question and is a floor,
# not an equal. Each timed statement returns one integer, so client transfer stays constant.
#
# The fixture. 20 idle dblink sessions (configurable) with application_name cc_bench_fixture. The
# self-check requires one group carrying exactly 20 connections before anything is timed.
#
# Usage:
#   ./scripts/bench-overhead.sh                 # 20 sessions, median of 20
#   ./scripts/bench-overhead.sh --sessions=50 --repeat=10
#   ./scripts/bench-overhead.sh --force         # required: it opens real sessions
#
# Needs a server with pg_connection_cause and dblink installed. The extension does not depend on
# dblink; the benchmark fixture does.
set -uo pipefail
cd "$(dirname "$0")/.."

PSQL=${PSQL:-psql}
PGDATABASE=${PGDATABASE:-postgres}
export PGDATABASE
sessions=20
repeat=20
force=0

while [ "$#" -gt 0 ]; do
    case "$1" in
        --sessions=*) sessions="${1#*=}" ;;
        --repeat=*)   repeat="${1#*=}" ;;
        --force)      force=1 ;;
        -h|--help)    sed -n '2,27p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) printf 'unknown argument: %s\n' "$1" >&2; exit 2 ;;
    esac
    shift
done

case "$sessions$repeat" in
    ''|*[!0-9]*) echo "sessions and repeat must be positive integers" >&2; exit 2 ;;
esac
[ "$sessions" -gt 0 ] && [ "$repeat" -gt 0 ] || {
    echo "sessions and repeat must be positive integers" >&2; exit 2
}

if [ "$force" -ne 1 ]; then
    cat >&2 <<'MSG'
  This script opens real client sessions through dblink and closes them at the end. Pass --force to
  confirm.
MSG
    exit 2
fi

q() { "$PSQL" -X -q -v ON_ERROR_STOP=1 -At -d "$PGDATABASE" -c "$1"; }

if [ "$(q "SELECT count(*) FROM pg_extension WHERE extname='pg_connection_cause'")" != 1 ]; then
    echo "  pg_connection_cause is not installed in $PGDATABASE" >&2
    exit 1
fi
if [ "$(q "SELECT count(*) FROM pg_extension WHERE extname='dblink'")" != 1 ]; then
    echo "  dblink is not installed in $PGDATABASE; the benchmark fixture needs it" >&2
    exit 1
fi

version=$(q "SELECT current_setting('server_version')")
printf '\n  \033[1mpg_connection_cause read-overhead benchmark\033[0m\n'
printf '  server %s, database %s, median of %s calls\n' "$version" "$PGDATABASE" "$repeat"
printf '  fixture: %s idle dblink sessions with application_name cc_bench_fixture\n\n' "$sessions"

sql=$(mktemp)
out=$(mktemp)
cleanup() { rm -f "$sql" "$out" "$out.times"; }
trap cleanup EXIT

{
    printf "SELECT dblink_connect('cc_bench_' || g,\n"
    printf "       format('dbname=%%s application_name=cc_bench_fixture', current_database()))\n"
    printf "  FROM generate_series(1, %s) g;\n" "$sessions"
    printf "DO \$check\$\n"
    printf "DECLARE n bigint;\n"
    printf "BEGIN\n"
    printf "  SELECT connections INTO n FROM public.connection_cause()\n"
    printf "   WHERE application_name = 'cc_bench_fixture' AND state = 'idle';\n"
    printf "  IF n IS DISTINCT FROM %s THEN\n" "$sessions"
    printf "    RAISE EXCEPTION 'fixture wrong: the fixture group has %% session(s), wanted %s', n;\n" "$sessions"
    printf "  END IF;\n"
    printf "END\n"
    printf "\$check\$;\n"
    printf '\\timing on\n'
    for _ in $(seq 1 "$repeat"); do printf 'SELECT count(*) FROM public.connection_cause();\n'; done
    for _ in $(seq 1 "$repeat"); do printf 'SELECT count(*) FROM public.connection_cause_text();\n'; done
    for _ in $(seq 1 "$repeat"); do printf 'SELECT count(*) FROM pg_catalog.pg_stat_activity;\n'; done
    printf '\\timing off\n'
    printf "SELECT dblink_disconnect('cc_bench_' || g) FROM generate_series(1, %s) g;\n" "$sessions"
} > "$sql"

if ! "$PSQL" -X -q -A -t -v ON_ERROR_STOP=1 -d "$PGDATABASE" -f "$sql" > "$out" 2>&1; then
    cat "$out" >&2
    echo "  the benchmark fixture or read failed; no timing is reported" >&2
    exit 1
fi

grep '^Time:' "$out" | sed 's/^Time: //; s/ ms$//' > "$out.times" || true
n=$(wc -l < "$out.times")
if [ "$n" -ne $((3 * repeat)) ]; then
    echo "  expected $((3 * repeat)) timings, got $n; refusing to report a median from them" >&2
    sed -n '1,40p' "$out" >&2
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

text=$(sed -n "1,${repeat}p" "$out.times" | median_ms)
textfn=$(sed -n "$((repeat + 1)),$((2 * repeat))p" "$out.times" | median_ms)
base=$(sed -n "$((2 * repeat + 1)),$((3 * repeat))p" "$out.times" | median_ms)

printf '  %-26s %-26s %s\n' 'connection_cause()' 'connection_cause_text()' 'baseline: pg_stat_activity'
printf '  %s\n' '------------------------------------------------------------------------------------------'
printf '  %-26s %-26s %s\n' "$text" "$textfn" "$base"
printf '\n  all times in milliseconds. The fixture sessions closed with the transaction-free psql run.\n\n'
