#!/usr/bin/env bash
# ci/repo-hooks.sh: pg_connection_cause's repository-owned CI steps.
set -uo pipefail
phase=${1:?usage: repo-hooks.sh setup|checks}
mode=${PGREG_MODE:-runner}
cc=${PGREG_CONTAINER:-}
case "$phase" in
setup)
    # Host mode: ci/job.sh copied only the default version script. The upgrade check needs the 0.1.0
    # script (in previous/) and the update script too. The runner and container jobs run make
    # install, which places them (DATA in the Makefile).
    if [ "$mode" = host ]; then
        extdir="$(docker exec "$cc" pg_config --sharedir)/extension"
        for f in pg_connection_cause--*.sql previous/pg_connection_cause--*.sql; do
            [ -f "$f" ] || continue
            docker cp "$f" "$cc:$extdir/${f##*/}" >/dev/null || exit 1
        done
    fi
    # The test-only sibling fixtures must be in the server's extension directory. In CI the runner
    # and container jobs run make install first, which installs them (see the Makefile). Copy a
    # sibling only when no control file of that name is there, so a real sibling (a family run) is
    # never replaced; the suite then skips that sibling's fixture cases.
    if [ "$mode" = host ]; then
        sharedir=$(docker exec "$cc" pg_config --sharedir)
    else
        sharedir=$(pg_config --sharedir)
    fi
    for ctl in test/fixtures/*.control; do
        [ -f "$ctl" ] || continue
        ext=$(basename "$ctl" .control)
        if [ "$mode" = host ]; then
            docker exec "$cc" test -e "$sharedir/extension/$ext.control" && continue
            for f in "$ctl" test/fixtures/"$ext"--*.sql; do
                docker cp "$f" "$cc:$sharedir/extension/$(basename "$f")" >/dev/null
            done
        else
            [ -e "$sharedir/extension/$ext.control" ] && continue
            [ -w "$sharedir/extension" ] || continue
            for f in "$ctl" test/fixtures/"$ext"--*.sql; do
                install -m 0644 "$f" "$sharedir/extension/$(basename "$f")"
            done
        fi
    done
    # The cross-role dblink fixture connects over the local socket; the disposable runner's hba
    # needs a local trust rule. The Docker job image is already trust, so this runs in runner mode only.
    if [ "$mode" = runner ]; then
        CI_DISPOSABLE_CLUSTER=1 ./ci/allow-local-test-auth.sh
    fi
    ;;
checks)
    # Stage 4 release checks. The benchmark uses dblink sessions; upgrade and uninstall use
    # scratch databases. All are repeatable from the same entry point as the rest of CI.
    if [ "$mode" = host ]; then
        docker exec -e PGPASSWORD=test "$cc" psql -X -U postgres -v ON_ERROR_STOP=1 -c 'CREATE EXTENSION IF NOT EXISTS dblink' >/dev/null
        docker exec "$cc" mkdir -p /tmp/pg_connection_cause-stage4/scripts >/dev/null
        docker cp scripts/. "$cc:/tmp/pg_connection_cause-stage4/scripts" >/dev/null
        if ! docker exec -u postgres -e PGDATABASE=postgres "$cc" \
                sh -c 'cd /tmp/pg_connection_cause-stage4 && bash scripts/bench-overhead.sh --force --sessions=10 --repeat=3'; then
            fail=1
        fi
        if ! docker exec -u postgres -e PGDATABASE=postgres "$cc" \
                sh -c 'cd /tmp/pg_connection_cause-stage4 && bash scripts/check-upgrade.sh'; then
            fail=1
        fi
        if ! docker exec -u postgres -e PGDATABASE=postgres "$cc" \
                sh -c 'cd /tmp/pg_connection_cause-stage4 && bash scripts/check-uninstall.sh'; then
            fail=1
        fi
    else
        psql -X -v ON_ERROR_STOP=1 -c 'CREATE EXTENSION IF NOT EXISTS dblink' >/dev/null
        ./scripts/bench-overhead.sh --force --sessions=10 --repeat=3 || fail=1
        ./scripts/check-upgrade.sh || fail=1
        ./scripts/check-uninstall.sh || fail=1
    fi
    [ "${fail:-0}" -eq 0 ] || exit 1
    ;;
*) echo "repo-hooks: unknown phase $phase" >&2; exit 2 ;;
esac
