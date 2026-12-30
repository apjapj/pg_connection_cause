#!/usr/bin/env bash
# ci/check-auth-guard.sh: scratch-server test for ci/allow-local-test-auth.sh.
#
# The real script changes pg_hba.conf, so these cases run only inside a uniquely named disposable
# container. The container is never listed, pruned or reused; it is removed by exact name on exit.
set -euo pipefail
cd "$(dirname "$0")/.."

if ! command -v docker >/dev/null 2>&1; then
    echo "ci/check-auth-guard.sh: the docker CLI is not on PATH" >&2
    exit 1
fi
if ! docker info >/dev/null 2>&1; then
    echo "ci/check-auth-guard.sh: the docker daemon is not answering" >&2
    exit 1
fi

c="pg_connection_cause-auth-guard-$$"
cleanup() {
    docker rm -f -v "$c" >/dev/null 2>&1 || true
}
trap cleanup EXIT

docker run -d --rm --name "$c" --label owner=pg_connection_cause \
    -e POSTGRES_HOST_AUTH_METHOD=trust postgres:18 >/dev/null

wait_ready() {
    local _
    for _ in $(seq 1 60); do
        if docker exec -u postgres "$c" psql -X -tAc 'SELECT 1' >/dev/null 2>&1; then
            return 0
        fi
        sleep 1
    done
    return 1
}

restart_server() {
    docker restart "$c" >/dev/null
    wait_ready
}

wait_ready

script=$(docker exec -u postgres "$c" mktemp)
docker cp ci/allow-local-test-auth.sh "$c:$script" >/dev/null
docker exec -u 0 "$c" chmod 755 "$script" >/dev/null

expect_refusal() {
    local why=$1
    local needle=$2
    shift 2
    local out
    local rc
    set +e
    out=$(docker exec -u 0 "$@" "$c" "$script" 2>&1)
    rc=$?
    set -e
    if [ "$rc" -eq 0 ]; then
        echo "FAIL: the script accepted $why" >&2
        printf '%s\n' "$out" >&2
        exit 1
    fi
    case "$out" in
        *"$needle"*)
            echo "ok: refuses $why"
            ;;
        *)
            echo "FAIL: $why did not report '$needle'" >&2
            printf '%s\n' "$out" >&2
            exit 1
            ;;
    esac
}

expect_success() {
    local why=$1
    shift
    local out
    set +e
    out=$(docker exec -u 0 "$@" "$c" "$script" 2>&1)
    rc=$?
    set -e
    if [ "$rc" -ne 0 ]; then
        echo "FAIL: the script refused $why" >&2
        printf '%s\n' "$out" >&2
        exit 1
    fi
    case "$out" in
        *"local test-role authentication is ready"*)
            echo "ok: accepts $why"
            ;;
        *)
            echo "FAIL: $why did not reach the ready message" >&2
            printf '%s\n' "$out" >&2
            exit 1
            ;;
    esac
}

expect_refusal "without the disposable-cluster flag" \
    "CI_DISPOSABLE_CLUSTER=1 is not set"

hba=$(docker exec -u postgres "$c" psql -X -tAc "SHOW hba_file")
outside=$(docker exec -u postgres "$c" mktemp)
docker exec -u postgres "$c" cp "$hba" "$outside"
docker exec -u postgres "$c" psql -X -v ON_ERROR_STOP=1 \
    -c "ALTER SYSTEM SET hba_file = '$outside'" >/dev/null
restart_server
[ "$(docker exec -u postgres "$c" psql -X -tAc "SHOW hba_file")" = "$outside" ]

expect_refusal "an hba_file outside the data directory and the config directory" \
    "hba_file is outside both the data directory" \
    -e CI_DISPOSABLE_CLUSTER=1

docker exec -u postgres "$c" psql -X -v ON_ERROR_STOP=1 \
    -c "ALTER SYSTEM RESET hba_file" >/dev/null
restart_server
[ "$(docker exec -u postgres "$c" psql -X -tAc "SHOW hba_file")" = "$hba" ]
docker exec -u postgres "$c" rm -f "$outside"

# Debian layout: the CI runner's pg-start starts <major> main, and SHOW cluster_name is <major>/main.
major=$(docker exec -u postgres "$c" psql -X -tAc "SHOW server_version_num")
major=$((major / 10000))
config_main="/etc/postgresql/$major/main"
config_other="/etc/postgresql/$major/other"
docker exec -u postgres "$c" mkdir -p "$config_main" "$config_other"
docker exec -u postgres "$c" cp "$hba" "$config_main/pg_hba.conf"
docker exec -u postgres "$c" cp "$hba" "$config_other/pg_hba.conf"
docker exec -u postgres "$c" psql -X -v ON_ERROR_STOP=1 \
    -c "ALTER SYSTEM SET hba_file = '$config_main/pg_hba.conf'" \
    -c "ALTER SYSTEM SET cluster_name = '$major/main'" >/dev/null
restart_server
[ "$(docker exec -u postgres "$c" psql -X -tAc "SHOW hba_file")" = "$config_main/pg_hba.conf" ]
[ "$(docker exec -u postgres "$c" psql -X -tAc "SHOW cluster_name")" = "$major/main" ]
expect_success "the Debian config-directory layout" \
    -e CI_DISPOSABLE_CLUSTER=1

docker exec -u postgres "$c" psql -X -v ON_ERROR_STOP=1 \
    -c "ALTER SYSTEM SET hba_file = '$config_other/pg_hba.conf'" >/dev/null
restart_server
expect_refusal "an hba_file in another cluster config directory" \
    "hba_file is outside both the data directory" \
    -e CI_DISPOSABLE_CLUSTER=1

docker exec -u postgres "$c" psql -X -v ON_ERROR_STOP=1 \
    -c "ALTER SYSTEM RESET hba_file" \
    -c "ALTER SYSTEM RESET cluster_name" >/dev/null
restart_server
[ "$(docker exec -u postgres "$c" psql -X -tAc "SHOW hba_file")" = "$hba" ]
docker exec -u postgres "$c" rm -rf "$config_main" "$config_other"

docker exec -u postgres "$c" createdb cc_guard_extra
expect_refusal "an unexpected database" \
    "database(s) outside the test set exist: cc_guard_extra" \
    -e CI_DISPOSABLE_CLUSTER=1
docker exec -u postgres "$c" dropdb cc_guard_extra

expect_success "a disposable cluster with the hba inside the data directory" \
    -e CI_DISPOSABLE_CLUSTER=1

echo "auth guard checks passed"
