#!/usr/bin/env bash
# ci/allow-local-test-auth.sh: CI-only preparation for the cross-role dblink fixture.
#
# The Forgejo pg-runner image trusts loopback on purpose, but its local socket rule may be peer. The
# tests connect roles over the default local socket, so this script prepends a local trust rule for
# this disposable runner and reloads the server. It is not installed, not part of the extension and
# not used by the Docker matrix in ci/job.sh. There is no restart and no host or machine-specific
# path literal.
#
# This script changes authentication, so it has three guards. It refuses unless the caller marks the
# cluster as disposable with CI_DISPOSABLE_CLUSTER=1, the configured hba_file is inside the server's
# own data directory or its Debian cluster config directory, and no database outside the test set
# exists. The CI runner image uses the Debian layout, so pg-start starts <major> main and its
# cluster_name is <major>/main. The config check uses this server's cluster_name, not an arbitrary
# server. Each refusal names the reason.
set -euo pipefail
cd "$(dirname "$0")/.."

refuse() {
    printf 'refusing: %s\n' "$*" >&2
    exit 1
}

[ "${CI_DISPOSABLE_CLUSTER:-}" = "1" ] \
    || refuse "CI_DISPOSABLE_CLUSTER=1 is not set; this script is only for a disposable CI cluster"

# Run the psql probes as postgres. As root that needs runuser; the CI runner already runs this
# script as postgres (ci/repo-hooks.sh in runner mode), and the Debian config directory is owned by
# postgres, so no elevation is needed there. Anything else is refused rather than guessed at.
case "$(id -un)" in
    root)     psql=(runuser -u postgres -- psql -X) ;;
    postgres) psql=(psql -X) ;;
    *) refuse "this script must run as root or as postgres" ;;
esac
hba=$("${psql[@]}" -tAc "SHOW hba_file")
data_dir=$("${psql[@]}" -tAc "SHOW data_directory")
[ -n "$hba" ] || refuse "SHOW hba_file returned nothing"
[ -n "$data_dir" ] || refuse "SHOW data_directory returned nothing"

data_real=$(realpath -e "$data_dir" 2>/dev/null) \
    || refuse "cannot resolve the data directory: $data_dir"
hba_real=$(realpath -e "$hba" 2>/dev/null) \
    || refuse "cannot resolve hba_file: $hba"
case "$hba_real" in
    "$data_real"/*) ;;
    *)
        # Debian keeps hba_file under /etc/postgresql/<major>/<cluster>. The CI runner's pg-start
        # starts pg_ctlcluster <major> main, and SHOW cluster_name is <major>/main there. Fall back
        # to main only because that is the cluster pg-start started; never to an arbitrary cluster.
        version_num=$("${psql[@]}" -tAc "SHOW server_version_num")
        case "$version_num" in
            ''|*[!0-9]*) refuse "cannot read server_version_num: $version_num" ;;
        esac
        major=$((version_num / 10000))
        cluster=$("${psql[@]}" -tAc "SHOW cluster_name")
        case "$cluster" in
            "") cluster=main ;;
            "$major"/*) cluster=${cluster#"$major"/} ;;
        esac
        case "$cluster" in
            ''|*/*) refuse "cluster_name is not a single cluster name: $cluster" ;;
        esac
        config_dir="/etc/postgresql/$major/$cluster"
        config_real=$(realpath -e "$config_dir" 2>/dev/null) || config_real=$config_dir
        case "$hba_real" in
            "$config_real"/*) ;;
            *) refuse "hba_file is outside both the data directory ($data_real) and the cluster config directory ($config_real): $hba_real" ;;
        esac
        ;;
esac

"${psql[@]}" -tAc "SELECT count(*) FROM pg_available_extensions WHERE name = 'dblink'" \
    | grep -qx 1 \
    || refuse "the dblink contrib extension is not available"

unexpected=$("${psql[@]}" -tAc \
    "SELECT string_agg(datname, ', ' ORDER BY datname)
       FROM pg_database
      WHERE datname NOT IN ('postgres', 'template0', 'template1', 'cc_test_db')")
[ -z "$unexpected" ] || refuse "database(s) outside the test set exist: $unexpected"

if ! grep -qE '^[[:space:]]*local[[:space:]]+all[[:space:]]+all[[:space:]]+trust([[:space:]]|$)' "$hba"; then
    tmp=$(mktemp)
    { printf 'local all all trust\n'; cat "$hba"; } > "$tmp"
    cat "$tmp" > "$hba"
    rm -f "$tmp"
    "${psql[@]}" -c "SELECT pg_reload_conf()" >/dev/null
fi

bad=$("${psql[@]}" -tAc "SELECT count(*) FROM pg_hba_file_rules WHERE error IS NOT NULL")
[ "$bad" = "0" ] || refuse "pg_hba.conf has $bad parse error(s)"
echo "local test-role authentication is ready"
