#!/bin/bash
# Live on-prem acceptance tests. See storage-e2e.md for configuration and order.
set -euo pipefail
umask 0077

# Privileged checks run locally on the EC2 instance; no service calls are mocked.
worker() {
  local action=$1 checkout=$2
  shift 2
  cd "$checkout"
  case "$action" in
    clean)
      local service
      for service in builder-minio builder-seaweedfs builder-api builder-api-proxy builder-datastore builder-memcached; do
        [[ ! -e "/hab/svc/$service" ]]
      done
      ;;
    legacy)
      [[ ! -d /hab/svc/builder-seaweedfs ]]
      hab pkg path core/minio >/dev/null
      hab svc status "$(origin)/builder-minio" | running
      ;;
    install)
      HAB_LICENSE=accept bash ./install.sh "$@"
      ;;
    uninstall)
      printf 'y\n' | bash ./uninstall.sh
      ;;
    source)
      [[ -d /hab/svc/builder-minio/data ]]
      [[ -n $(find /hab/svc/builder-minio/data -type f ! -path '*/.minio.sys/*' -print -quit) ]]
      local config=/hab/user/builder-minio/config/user.toml
      if [[ ! -f "$config" ]]; then config=/hab/svc/builder-minio/user.toml; fi
      [[ -f "$config" ]]
      {
        sha256sum "$config"
        find /hab/svc/builder-minio/data -type f ! -path '*/.minio.sys/*' -exec sha256sum {} +
      } | LC_ALL=C sort | sha256sum
      ;;
    migrated)
      local migration=/hab/svc/builder-seaweedfs/var/migration
      [[ ! -f "$migration/failed" && ! -f "$migration/in-progress.json" ]]
      jq -e --argjson count "$1" '.objects >= $count' "$migration/complete.json" >/dev/null
      jq -e --argjson count "$1" 'length >= $count' "$migration/source-manifest.json" >/dev/null
      ;;
    storage)
      hab svc status "$(origin)/builder-seaweedfs" | running
      if hab svc status "$(origin)/builder-minio" 2>/dev/null | running; then
        echo 'Legacy MinIO is still running.' >&2
        return 1
      fi
      ;;
    backend)
      # A split backend must not also be the machine serving the Builder API.
      local service
      for service in builder-api builder-api-proxy; do
        if hab svc status "$(origin)/$service" 2>/dev/null | running; then
          echo "Run backend phases on the backend instance; $service is running here." >&2
          return 1
        fi
      done
      ;;
    frontend)
      # A split frontend uses the backend's artifact store and datastore.
      [[ ! -d /hab/svc/builder-seaweedfs && ! -d /hab/svc/builder-minio && ! -d /hab/svc/builder-datastore ]]
      hab svc status "$(origin)/builder-api" | running
      hab svc status "$(origin)/builder-api-proxy" | running
      local endpoint
      endpoint=$(awk '/^\[s3\]/ { active=1; next } /^\[/ { active=0 } active { print }' \
        /hab/user/builder-api/config/user.toml | sed -n 's/^[[:space:]]*endpoint[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p')
      [[ "$endpoint" == "$1" ]]
      ;;
    block)
      # Occupy the hook's temporary MinIO port with an unrelated, empty server.
      # Its data and credentials are separate from the legacy artifact store.
      if (echo >/dev/tcp/127.0.0.1/19001) 2>/dev/null; then
        echo 'Port 19001 is already in use; cannot inject a migration failure.' >&2
        return 1
      fi
      local scratch binary pid attempt
      scratch=$(mktemp -d /tmp/builder-storage-e2e.XXXXXXXX)
      binary=$(hab pkg path core/minio)/bin/minio
      mkdir "$scratch/data"
      nohup env MINIO_ACCESS_KEY=e2e-blocker MINIO_SECRET_KEY=e2e-blocker-secret MINIO_BROWSER=off \
        "$binary" --quiet --config-dir "$scratch/config" server \
        --address 127.0.0.1:19001 "$scratch/data" >"$scratch/server.log" 2>&1 </dev/null &
      pid=$!
      printf '%s\n' "$pid" >"$scratch/PID"
      for ((attempt=0; attempt<30; attempt++)); do
        if (echo >/dev/tcp/127.0.0.1/19001) 2>/dev/null; then
          printf '%s\n' "$scratch"
          return
        fi
        if ! kill -0 "$pid" 2>/dev/null; then break; fi
        sleep 1
      done
      cat "$scratch/server.log" >&2
      kill "$pid" 2>/dev/null || true
      return 1
      ;;
    unblock)
      [[ "$1" == /tmp/builder-storage-e2e.* && -f "$1/PID" ]]
      local pid attempt
      pid=$(cat "$1/PID")
      kill "$pid" 2>/dev/null || true
      for ((attempt=0; attempt<30; attempt++)); do
        if ! (echo >/dev/tcp/127.0.0.1/19001) 2>/dev/null; then return; fi
        sleep 1
      done
      echo "Failure-injection listener did not stop; inspect $1" >&2
      return 1
      ;;
    stopped)
      local service
      for service in builder-api builder-api-proxy; do
        if hab svc status "$(origin)/$service" 2>/dev/null | running; then
          echo "$service restarted after migration failed." >&2
          return 1
        fi
      done
      ;;
    failed)
      [[ -f /hab/svc/builder-seaweedfs/var/migration/failed ]]
      [[ ! -f /hab/svc/builder-seaweedfs/var/migration/complete.json ]]
      ;;
    *) echo "Unknown worker action: $action" >&2; return 1 ;;
  esac
}
origin() (
  # This is runtime installer configuration, deliberately isolated from test HAB_* variables.
  # shellcheck source=/dev/null
  source ./bldr.env || exit $?
  printf '%s\n' "${BLDR_ORIGIN:-habitat}"
)
running() {
  awk 'NR > 1 && $3 == "up" && $4 == "up" { found=1 } END { exit !found }'
}
read_install_defaults() (
  # shellcheck source=/dev/null
  source "$1" || exit $?
  printf '%s\n' "${APP_URL:-http://localhost}" \
    "${SEAWEEDFS_ENDPOINT:-${MINIO_ENDPOINT:-}}" \
    "${HAB_BLDR_URL:-https://bldr.habitat.sh/}"
)
require_test_endpoint() {
  local endpoint=${1%/} registry=${2%/}
  if [[ "$endpoint" == "$registry" ]]; then
    echo 'Export HAB_BLDR_URL pointing to the on-prem test Builder, not the package registry in bldr.env.' >&2
    return 1
  fi
  case "$endpoint" in
    https://bldr.habitat.sh|http://bldr.habitat.sh|https://bldr.habitat.sh/*|http://bldr.habitat.sh/*)
      echo 'The live tests must not upload artifacts to the public Builder.' >&2
      return 1 ;;
    http://*|https://*) ;;
    *) echo 'HAB_BLDR_URL must be an HTTP(S) on-prem Builder URL.' >&2; return 1 ;;
  esac
}
if [[ "${1:-}" == _worker ]]; then
  shift
  worker "$@"
  exit
fi

if [[ $# -lt 1 || $# -gt 2 ]]; then
  echo "Usage: bash $0 PHASE [TEST_CONFIG]" >&2
  echo "Phases: install-fresh, verify-fresh, seed, upgrade, failure, recover, verify," >&2
  echo "        install-frontend, stop-frontend, verify-frontend, verify-upgrade, verify-recovery" >&2
  exit 2
fi
phase=$1
case "$phase" in
  install-fresh|verify-fresh|seed|upgrade|failure|recover|verify|install-frontend|stop-frontend|verify-frontend|verify-upgrade|verify-recovery) ;;
  *) echo "Unknown phase: $phase" >&2; exit 2 ;;
esac
script=$(realpath "${BASH_SOURCE[0]}")
repo=$(cd "$(dirname "$script")/../.." && pwd)
# Read installer defaults in a subshell so public-registry credentials do not
# overwrite the caller's standard HAB_* environment for the on-prem tests.
install_defaults=$(read_install_defaults "$repo/bldr.env")
mapfile -t install_defaults <<<"$install_defaults"
if [[ $# == 2 ]]; then
  # Optional fixture settings; SSH targets and a separate config are not required.
  # shellcheck disable=SC1090
  source "$2"
fi
TEST_LAYOUT=${TEST_LAYOUT:-single-node}
export HAB_BLDR_URL=${HAB_BLDR_URL:-${install_defaults[0]}}
require_test_endpoint "$HAB_BLDR_URL" "${install_defaults[2]}"
STATE_DIR=${STATE_DIR:-$HOME/on-prem-storage-test-results/$TEST_LAYOUT}
[[ "$STATE_DIR" == /* ]]
case "$TEST_LAYOUT" in
  single-node) ;;
  separate-backend)
    STORAGE_ENDPOINT=${STORAGE_ENDPOINT:-${install_defaults[1]}}
    : "${STORAGE_ENDPOINT:?Set the backend S3 endpoint reachable from the frontend}"
    case "$STORAGE_ENDPOINT $HAB_BLDR_URL" in
      *localhost*|*://127.*|*://0.0.0.0*|*://\[::1\]*)
        echo 'Split deployments require reachable backend and frontend addresses, not loopback URLs.' >&2
        exit 2 ;;
    esac
    ;;
  *) echo "Unknown layout: $TEST_LAYOUT" >&2; exit 2 ;;
esac
case "$phase" in
  install-frontend|stop-frontend|verify-frontend|verify-upgrade|verify-recovery)
    [[ "$TEST_LAYOUT" == separate-backend ]] ;;
esac
for tool in jq curl sha256sum; do command -v "$tool" >/dev/null; done
if [[ "$phase" != install-fresh && "$phase" != install-frontend ]]; then command -v hab >/dev/null; fi
mkdir -p "$STATE_DIR"
chmod 0700 "$STATE_DIR"
blocker=""
auth_header=$STATE_DIR/.authorization
cleanup() {
  local status=$?
  if [[ -n "$blocker" ]]; then local_node unblock "$blocker" || status=1; fi
  rm -f "$auth_header"
  if ((status != 0)); then echo "FAILED: $TEST_LAYOUT / $phase. Evidence: $STATE_DIR" >&2; fi
  exit "$status"
}
trap cleanup EXIT

local_node() {
  if ((EUID == 0)); then
    bash "$script" _worker "$1" "$repo" "${@:2}"
  else
    sudo bash "$script" _worker "$1" "$repo" "${@:2}"
  fi
}
install_nodes() {
  if [[ "$TEST_LAYOUT" == single-node ]]; then
    local_node install || return $?
  else
    local_node install --install-postgresql --install-seaweedfs || return $?
  fi
}
uninstall_nodes() {
  if [[ "$TEST_LAYOUT" == separate-backend ]]; then
    # The operator stops the frontend on its own instance before the backend upgrade.
    if curl --silent --fail --max-time 5 "${HAB_BLDR_URL%/}/v1/status" >/dev/null; then
      echo 'Run stop-frontend on the frontend instance before upgrading the backend.' >&2
      return 1
    fi
  fi
  local_node uninstall
}
wait_for_api() {
  local attempt
  for ((attempt=0; attempt<120; attempt++)); do
    if curl --silent --fail --max-time 5 "${HAB_BLDR_URL%/}/v1/status" >/dev/null; then return; fi
    sleep 2
  done
  echo 'Builder API did not become ready.' >&2
  return 1
}
wait_for_check() {
  local name=$1 attempt
  shift
  for ((attempt=0; attempt<120; attempt++)); do
    if "$@" >"$STATE_DIR/$name.log" 2>&1; then return; fi
    sleep 2
  done
  cat "$STATE_DIR/$name.log" >&2
  echo "Timed out waiting for $name." >&2
  return 1
}
check_storage() {
  wait_for_check storage local_node storage
}
verify_artifacts() {
  local record ident target expected actual nonce attempt http_status curl_status deadline request_timeout
  local max_attempts=${1:-1}
  [[ "$max_attempts" =~ ^[1-9][0-9]*$ ]] || return 1
  if [[ ! -s "$STATE_DIR/artifacts.jsonl" ]]; then
    echo 'No seeded artifact evidence to verify.' >&2
    return 1
  fi
  while IFS= read -r record; do
    ident=$(jq -er '.ident | strings' <<<"$record") || return 1
    target=$(jq -er '.target | strings' <<<"$record") || return 1
    expected=$(jq -er '.sha256 | strings' <<<"$record") || return 1
    deadline=$((SECONDS + 120))
    for ((attempt=1; attempt<=max_attempts; attempt++)); do
      request_timeout=$((deadline - SECONDS))
      if ((request_timeout <= 0)); then
        echo "Artifact readiness timed out: $ident ($target)" >&2
        return 1
      fi
      # Every attempt bypasses the proxy cache and uses only the remaining budget.
      nonce="$(date +%s%N)-$RANDOM"
      curl_status=0
      http_status=$(curl --silent --show-error --connect-timeout 5 --max-time "$request_timeout" \
        --header "@$auth_header" --header 'Cache-Control: no-cache' \
        --user-agent "on-prem-storage-e2e/$nonce" --write-out '%{http_code}' \
        "${HAB_BLDR_URL%/}/v1/depot/pkgs/$ident/download?target=$target" \
        --output "$STATE_DIR/download.hart") || curl_status=$?
      if ((curl_status == 0)); then
        case "$http_status" in
          200) break ;;
          404|429|500|502|503|504) ;; # Bounded retries for storage/proxy startup.
          *) echo "Artifact download failed: HTTP $http_status for $ident ($target)" >&2; return 1 ;;
        esac
      else
        case "$curl_status" in
          6|7|18|28|52|55|56) ;; # DNS, connection, timeout, or interrupted transfer.
          *) echo "Artifact download failed: curl exit $curl_status for $ident ($target)" >&2; return 1 ;;
        esac
      fi
      if ((attempt == max_attempts)); then
        echo "Artifact unavailable after $attempt attempts: $ident ($target), HTTP $http_status, curl exit $curl_status" >&2
        return 1
      fi
      echo "Artifact not ready: $ident ($target), HTTP $http_status, curl exit $curl_status; retrying." >&2
      sleep 2
    done
    actual=$(sha256sum <"$STATE_DIR/download.hart") || return 1
    if [[ "${actual%% *}" != "$expected" ]]; then
      echo "Downloaded artifact differs from the original: $ident ($target)" >&2
      return 1
    fi
    echo "Verified $ident ($target)"
  done <"$STATE_DIR/artifacts.jsonl"
}
upload_artifact() {
  local metadata hash
  metadata=$(hab pkg info --json "$1")
  [[ $(jq -r '.origin' <<<"$metadata") == "$HAB_ORIGIN" ]]
  # These fixtures must be new releases; do not allow existing records to bypass upload.
  local code ident target
  ident=$(jq -r '.ident' <<<"$metadata") target=$(jq -r '.target' <<<"$metadata")
  code=$(curl --silent --show-error --max-time 15 --header "@$auth_header" --output /dev/null \
    --write-out '%{http_code}' "${HAB_BLDR_URL%/}/v1/depot/pkgs/$ident?target=$target")
  [[ "$code" == 404 ]]
  hab pkg upload "$1"
  hash=$(sha256sum <"$1")
  jq -c --arg hash "${hash%% *}" '{ident, target, sha256: $hash}' <<<"$metadata" >>"$STATE_DIR/artifacts.jsonl"
}
prepare_origin() {
  local code
  code=$(curl --silent --show-error --max-time 15 --header "@$auth_header" --output /dev/null \
    --write-out '%{http_code}' "${HAB_BLDR_URL%/}/v1/depot/origins/$HAB_ORIGIN")
  case "$code" in
    404) hab origin create "$HAB_ORIGIN" ;;
    200) ;;
    *) echo "Origin lookup returned HTTP $code" >&2; return 1 ;;
  esac
  hab origin key upload --pubfile "$ORIGIN_PUBLIC_KEY"
}
verify_upgrade() {
  wait_for_api
  check_storage
  wait_for_check migration local_node migrated "$(wc -l <"$STATE_DIR/artifacts.jsonl")"
  local_node source >"$STATE_DIR/source-after.sha256"
  cmp "$STATE_DIR/source-before.sha256" "$STATE_DIR/source-after.sha256"
  verify_artifacts 30
  upload_artifact "$POST_UPGRADE_ARTIFACT"
  verify_artifacts 30
}

case "$phase" in
  install-fresh|install-frontend|stop-frontend|verify-frontend) ;;
  *)
    : "${HAB_AUTH_TOKEN:?Export a token issued by the on-prem Builder in the test shell; keep the registry token in bldr.env}"
    export HAB_AUTH_TOKEN
    printf 'Authorization: Bearer %s\n' "$HAB_AUTH_TOKEN" >"$auth_header"
    ;;
esac
case "$phase" in
  verify-fresh|seed)
    if ! declare -p ARTIFACTS >/dev/null 2>&1; then
      ARTIFACTS=("${TEST_ARTIFACT:?Set a signed test artifact path}")
    fi
    [[ ${#ARTIFACTS[@]} -gt 0 ]]
    : "${HAB_ORIGIN:?Set a dedicated test origin}"
    export HAB_ORIGIN
    : "${ORIGIN_PUBLIC_KEY:?Set the public signing key path for the fixtures}"
    ;;
  upgrade|recover|verify-upgrade|verify-recovery)
    : "${HAB_ORIGIN:?Set the test origin}"
    export HAB_ORIGIN
    : "${POST_UPGRADE_ARTIFACT:?Set a different signed release for testing new uploads}"
    ;;
esac
if [[ "$TEST_LAYOUT" == separate-backend ]]; then
  case "$phase" in
    install-frontend|stop-frontend|verify-frontend) ;;
    *) local_node backend ;;
  esac
fi
case "$phase" in
  install-frontend)
    [[ ! -d /hab/svc/builder-seaweedfs && ! -d /hab/svc/builder-minio && ! -d /hab/svc/builder-datastore ]]
    local_node install --install-frontend 2>&1 | tee "$STATE_DIR/frontend-install.log"
    wait_for_api
    wait_for_check frontend local_node frontend "$STORAGE_ENDPOINT"
    touch "$STATE_DIR/frontend-installed"
    ;;
  stop-frontend)
    local_node frontend "$STORAGE_ENDPOINT"
    local_node uninstall 2>&1 | tee "$STATE_DIR/frontend-uninstall.log"
    local_node stopped
    ;;
  verify-frontend)
    wait_for_api
    wait_for_check frontend local_node frontend "$STORAGE_ENDPOINT"
    ;;
  install-fresh)
    [[ ! -e "$STATE_DIR/artifacts.jsonl" ]]
    local_node clean
    install_nodes 2>&1 | tee "$STATE_DIR/fresh-install.log"
    if [[ "$TEST_LAYOUT" == single-node ]]; then wait_for_api; fi
    check_storage
    touch "$STATE_DIR/fresh-installed"
    if [[ "$TEST_LAYOUT" == separate-backend ]]; then
      echo 'Next: run install-frontend on the frontend instance, then verify-fresh here.'
    fi
    ;;
  verify-fresh|seed)
    [[ ! -e "$STATE_DIR/artifacts.jsonl" ]]
    if [[ "$phase" == seed ]]; then
      local_node legacy
    else
      [[ -f "$STATE_DIR/fresh-installed" ]]
      check_storage
    fi
    wait_for_api
    prepare_origin
    : >"$STATE_DIR/artifacts.jsonl"
    for artifact in "${ARTIFACTS[@]}"; do upload_artifact "$artifact"; done
    verify_artifacts
    if [[ "$phase" == seed ]]; then
      local_node source >"$STATE_DIR/source-before.sha256"
      touch "$STATE_DIR/minio-seeded"
    else
      touch "$STATE_DIR/fresh-passed"
    fi
    ;;
  upgrade|failure)
    [[ -f "$STATE_DIR/minio-seeded" && ! -f "$STATE_DIR/upgrade-passed" && ! -f "$STATE_DIR/failure-validated" ]]
    local_node legacy
    if [[ "$TEST_LAYOUT" == single-node ]]; then verify_artifacts; fi
    uninstall_nodes 2>&1 | tee "$STATE_DIR/uninstall.log"
    local_node source >"$STATE_DIR/source-after.sha256"
    cmp "$STATE_DIR/source-before.sha256" "$STATE_DIR/source-after.sha256"
    if [[ "$phase" == failure ]]; then
      blocker=$(local_node block)
      if install_nodes >"$STATE_DIR/failed-install.log" 2>&1; then
        echo 'Installer reported success despite the injected migration failure.' >&2
        exit 1
      fi
      local_node failed
      local_node stopped
      if [[ "$TEST_LAYOUT" == separate-backend ]] &&
         curl --silent --fail --max-time 5 "${HAB_BLDR_URL%/}/v1/status" >/dev/null; then
        echo 'The frontend restarted before migration recovered.' >&2
        exit 1
      fi
      grep -q 'Original MinIO data retained' "$STATE_DIR/failed-install.log"
      local_node source >"$STATE_DIR/source-after.sha256"
      cmp "$STATE_DIR/source-before.sha256" "$STATE_DIR/source-after.sha256"
      local_node unblock "$blocker"
      blocker=""
      touch "$STATE_DIR/failure-validated"
    else
      install_nodes 2>&1 | tee "$STATE_DIR/upgrade-install.log"
      if [[ "$TEST_LAYOUT" == single-node ]]; then
        verify_upgrade
        touch "$STATE_DIR/upgrade-passed"
      else
        touch "$STATE_DIR/upgrade-installed"
        echo 'Next: run install-frontend on the frontend instance, then verify-upgrade here.'
      fi
    fi
    ;;
  recover)
    [[ -f "$STATE_DIR/failure-validated" && ! -f "$STATE_DIR/recovery-passed" ]]
    install_nodes 2>&1 | tee "$STATE_DIR/recovery-install.log"
    if [[ "$TEST_LAYOUT" == single-node ]]; then
      verify_upgrade
      touch "$STATE_DIR/recovery-passed"
    else
      touch "$STATE_DIR/recovery-installed"
      echo 'Next: run install-frontend on the frontend instance, then verify-recovery here.'
    fi
    ;;
  verify-upgrade|verify-recovery)
    if [[ "$phase" == verify-upgrade ]]; then
      [[ -f "$STATE_DIR/upgrade-installed" && ! -f "$STATE_DIR/upgrade-passed" ]]
    else
      [[ -f "$STATE_DIR/recovery-installed" && ! -f "$STATE_DIR/recovery-passed" ]]
    fi
    verify_upgrade
    if [[ "$phase" == verify-upgrade ]]; then touch "$STATE_DIR/upgrade-passed"; else touch "$STATE_DIR/recovery-passed"; fi
    ;;
  verify)
    wait_for_api
    check_storage
    verify_artifacts
    ;;
esac
jq -nc --arg layout "$TEST_LAYOUT" --arg phase "$phase" --arg time "$(date -u +%FT%TZ)" \
  --arg node "$(cat /etc/machine-id)" \
  '{layout: $layout, phase: $phase, node: $node, passed_at: $time}' >>"$STATE_DIR/results.jsonl"
echo "PASSED: $TEST_LAYOUT / $phase. Evidence: $STATE_DIR"
