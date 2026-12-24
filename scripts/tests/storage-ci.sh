#!/bin/bash
# Single-node storage CI; run as root on a disposable systemd host.
set -euo pipefail
umask 077

wait_services() {
  local storage=$1 service attempt ready
  for service in builder-datastore "$storage" builder-memcached builder-api builder-api-proxy; do
    ready=false
    for ((attempt=0; attempt<120; attempt++)); do
      if hab svc status "${BLDR_ORIGIN}/$service" | awk \
        'NR > 1 && $3 == "up" && $4 == "up" { found=1 } END { exit !found }'; then
        ready=true
        break
      fi
      sleep 2
    done
    if [[ "$ready" != true ]]; then
      echo "$service did not become ready." >&2
      return 1
    fi
  done
}

stop_bootstrap() {
  local attempt
  if [[ -z "$bootstrap_pid" ]]; then return 0; fi
  kill "$bootstrap_pid" 2>/dev/null || true
  for ((attempt=0; attempt<30; attempt++)); do
    if ! kill -0 "$bootstrap_pid" 2>/dev/null; then break; fi
    sleep 1
  done
  kill -KILL "$bootstrap_pid" 2>/dev/null || true
  wait "$bootstrap_pid" 2>/dev/null || true
  bootstrap_pid=""
}

wait_for_token() {
  local attempt
  for ((attempt=0; attempt<120; attempt++)); do
    if [[ -s "$token_file" ]]; then return; fi
    if [[ -n "$bootstrap_pid" ]] && ! kill -0 "$bootstrap_pid" 2>/dev/null; then
      echo 'Legacy API token bootstrap exited before creating a token.' >&2
      return 1
    fi
    sleep 2
  done
  echo 'Builder did not provision the CI account/token.' >&2
  return 1
}

provision_account() {
  local mode=$1 config=/hab/user/builder-api/config/user.toml attempt stopped=false
  install -d -o hab -g hab -m 0700 /hab/svc/builder-api/var/ci-token
  if [[ "$mode" == legacy ]]; then
    # The legacy binary supports provisioning, but its Habitat template omits it.
    # Use a private copy of its rendered configuration; don't modify the package.
    hab svc stop "${BLDR_ORIGIN}/builder-api"
    for ((attempt=0; attempt<120; attempt++)); do
      if hab svc status "${BLDR_ORIGIN}/builder-api" | awk \
        'NR > 1 && $3 == "down" && $4 == "down" { found=1 } END { exit !found }'; then
        stopped=true
        break
      fi
      sleep 2
    done
    if [[ "$stopped" != true ]]; then
      echo 'The normal API did not stop before token bootstrap.' >&2
      return 1
    fi
    bootstrap_dir=$(mktemp -d /hab/svc/builder-api/var/ci-bootstrap.XXXXXXXX)
    chown hab:hab "$bootstrap_dir"
    config="$bootstrap_dir/config.toml"
    cp /hab/svc/builder-api/config/config.toml "$config"
    chown hab:hab "$config"
    chmod 0600 "$config"
  fi
  cat >> "$config" <<'CONFIG'

[provision]
auto_provision_account = true
username = "storage-ci"
email = "storage-ci@example.invalid"
origins = ["storage-validation"]
channels = ["stable"]
token_path = "/hab/svc/builder-api/var/ci-token"
CONFIG
  if [[ "$mode" == legacy ]]; then
    # The legacy package doesn't expose chpst. Switch users with the host's
    # runuser, and set HOME before invoking the CLI as the service account.
    runuser -u hab -- env HOME=/hab/svc/builder-api/data \
      "$(command -v hab)" pkg exec "${BLDR_ORIGIN}/builder-api" \
      bldr-api start -c "$config" \
      >"$STATE_DIR/token-bootstrap.log" 2>&1 &
    bootstrap_pid=$!
  fi
  # In the fresh case, Habitat restarts the API after user.toml changes.
  wait_for_token
  chmod 0600 "$token_file"
  if [[ "$mode" == legacy ]]; then
    stop_bootstrap
    rm -rf "$bootstrap_dir"
    bootstrap_dir=""
    hab svc start "${BLDR_ORIGIN}/builder-api"
  fi
}

build_fixture() {
  local version=$1 studio_version
  sed -i "s/^pkg_version=.*/pkg_version=$version/" "$fixture/habitat/plan.sh"
  studio_version=$(hab --version | awk '{print $2}' | cut -d/ -f1)
  hab pkg install "chef/hab-studio/$studio_version" --channel base
  hab pkg build --keys "$HAB_ORIGIN" "${fixture#"$repo/"}"
  # shellcheck disable=SC1091
  source results/last_build.env
  : "${pkg_artifact:?Habitat build did not record an artifact filename}"
  built_artifact="$repo/results/$pkg_artifact"
  test -f "$built_artifact"
}

run_scenario() {
  local scenario=$1
  case "$scenario" in
    fresh)
      bash scripts/tests/storage-e2e.sh verify-fresh ;;
    upgrade)
      bash scripts/tests/storage-e2e.sh seed
      bash scripts/tests/storage-e2e.sh upgrade ;;
    recovery)
      bash scripts/tests/storage-e2e.sh seed
      bash scripts/tests/storage-e2e.sh failure
      bash scripts/tests/storage-e2e.sh recover ;;
  esac
}

if ((EUID != 0)); then
  echo 'Run this test as root on a disposable host.' >&2
  exit 1
fi
scenario=${1:-fresh}
case "$scenario" in
  fresh|upgrade|recovery) ;;
  *) echo "Unknown single-node CI scenario: $scenario" >&2; exit 2 ;;
esac
repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
cd "$repo"
# shellcheck disable=SC1091
source ./bldr.env
export HAB_LICENSE=accept
export HAB_NONINTERACTIVE=true
export HAB_ORIGIN=storage-validation
export TEST_LAYOUT=single-node
export STATE_DIR="${RUNNER_TEMP:-/tmp}/on-prem-storage-ci-$scenario"
[[ ! -e "$STATE_DIR" ]]
fixture="" bootstrap_dir="" bootstrap_pid="" built_artifact=""
token_file=/hab/svc/builder-api/var/ci-token/HAB_AUTH_TOKEN
cleanup() {
  local status=$?
  trap - EXIT
  # Diagnostics and cleanup must not stop at the first error under errexit.
  set +e
  stop_bootstrap
  if ((status != 0)); then
    # Mask an early bootstrap token before printing diagnostics, even if the
    # failure occurred before the normal token export at the end of setup.
    if [[ "${GITHUB_ACTIONS:-}" == true && -s "$token_file" ]]; then
      printf '::add-mask::%s\n' "$(cat "$token_file")"
    fi
    echo "Failure diagnostics: $scenario"
    if command -v hab >/dev/null 2>&1; then hab svc status || true; fi
    journalctl -u hab-sup --since "10 minutes ago" --no-pager -n 150 || true
    # Restart loops can push the original initdb error out of the recent tail.
    echo 'Datastore install-hook logs:'
    journalctl -u hab-sup --no-pager -o cat \
      | awk '/builder-datastore.*hook\[install\]/' || true
    if [[ -f "$STATE_DIR/token-bootstrap.log" ]]; then
      echo 'Legacy API token bootstrap log:'
      tail -n 80 "$STATE_DIR/token-bootstrap.log" || true
    fi
  fi
  if [[ -n "$fixture" ]]; then rm -rf "$fixture"; fi
  if [[ -n "$bootstrap_dir" ]]; then rm -rf "$bootstrap_dir"; fi
  exit "$status"
}
trap cleanup EXIT

# Hooks run as hab, while the Supervisor runs as root. Give the CLI a home
# that the service account can access instead of inheriting /root.
getent group hab >/dev/null || groupadd --system hab
id -u hab >/dev/null 2>&1 || useradd --system --gid hab --no-create-home hab
install -d -o hab -g hab -m 0700 /hab/storage-ci-home

install -d /etc/systemd/system/hab-sup.service.d
cat > /etc/systemd/system/hab-sup.service.d/storage-ci.conf <<'SUPERVISOR_ENV'
[Service]
Environment="HAB_NONINTERACTIVE=true"
Environment="HAB_LICENSE=accept"
Environment="HOME=/hab/storage-ci-home"
SUPERVISOR_ENV
systemctl daemon-reload

if [[ "$scenario" == fresh ]]; then
  HAB_BLDR_URL=http://localhost bash scripts/tests/storage-e2e.sh install-fresh
  provision_account fresh
else
  bash scripts/tests/storage-e2e.sh _worker clean "$repo"
  baseline="$repo/.storage-baseline"
  test -f "$baseline/scripts/provision.sh"
  # Refuse an accidental SeaweedFS baseline; the workflow pins a MinIO installer.
  grep -q '^start_minio()' "$baseline/scripts/provision.sh"
  cp bldr.env "$baseline/bldr.env"
  cat >> "$baseline/bldr.env" <<'BASELINE'
export BLDR_CHANNEL=on-prem-base
export MINIO_ENDPOINT=http://localhost:9000
export MINIO_BUCKET=habitat-builder-artifact-store.local
export MINIO_ACCESS_KEY=depot
export MINIO_SECRET_KEY=password
BASELINE
  # Bootstrap with the current installer first: the pinned old installer would
  # otherwise request an obsolete CLI. This doesn't install any Builder service.
  (cd scripts; bash ./install-hab.sh)
  mkdir -p "$STATE_DIR"
  (cd "$baseline"; bash ./install.sh)
  # The old install wrapper can mask failures; require healthy services explicitly.
  wait_services builder-minio
  test -d /hab/svc/builder-minio/data
  test ! -e /hab/svc/builder-seaweedfs
  provision_account legacy
fi

# Build signed dependency-free fixtures with the normal root key cache/results.
hab origin key generate "$HAB_ORIGIN"
# Studio mounts the checkout at /src; keep the build context inside it.
fixture=$(mktemp -d "$repo/.storage-ci-fixture.XXXXXXXX")
mkdir -p "$fixture/habitat"
cat > "$fixture/habitat/plan.sh" <<'PLAN'
pkg_name=storage-ci-artifact
pkg_origin=storage-validation
pkg_version=1.0.0
pkg_maintainer="Storage CI <storage-ci@example.invalid>"
pkg_license=('Apache-2.0')
pkg_deps=()
pkg_build_deps=()
do_download() { return 0; }
do_verify() { return 0; }
do_unpack() { return 0; }
do_build() { return 0; }
do_strip() { return 0; }
do_install() {
  mkdir -p "$pkg_prefix/share"
  dd if=/dev/urandom of="$pkg_prefix/share/artifact-data" bs=1048576 count=1
}
PLAN
build_fixture 1.0.0
export TEST_ARTIFACT="$built_artifact"
if [[ "$scenario" != fresh ]]; then
  build_fixture 1.0.1
  export POST_UPGRADE_ARTIFACT="$built_artifact"
fi
key_name=$(hab pkg info --json "$TEST_ARTIFACT" | jq -er '.key_name')
export ORIGIN_PUBLIC_KEY="/hab/cache/keys/$key_name.pub"
test -r "$ORIGIN_PUBLIC_KEY"
if [[ "$scenario" == fresh ]]; then wait_services builder-seaweedfs; else wait_services builder-minio; fi

export HAB_BLDR_URL=http://localhost
HAB_AUTH_TOKEN=$(cat "$token_file")
export HAB_AUTH_TOKEN
if [[ "${GITHUB_ACTIONS:-}" == true ]]; then printf '::add-mask::%s\n' "$HAB_AUTH_TOKEN"; fi
run_scenario "$scenario"
wait_services builder-seaweedfs
