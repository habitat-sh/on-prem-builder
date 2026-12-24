#!/bin/bash
# Installer and live-runner regression checks without installing services.
set -euo pipefail
repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp "$repo/install.sh" "$work/install.sh"
mkdir -p "$work/scripts" "$work/bin"
touch "$work/NOTICE" "$work/LICENSE-NOTICE"
printf 'export HAB_AUTH_TOKEN=registry-test-token\nexport HAB_BLDR_URL=https://registry.example\n' >"$work/bldr.env"
cat >"$work/bin/sudo" <<'SUDO'
#!/bin/bash
exec "$@"
SUDO
for script in install-hab.sh hab-sup.service.sh provision.sh; do
  cat >"$work/scripts/$script" <<'STUB'
#!/bin/bash
set -euo pipefail
name=${0##*/}
[[ "$HAB_AUTH_TOKEN" == registry-test-token && "$HAB_BLDR_URL" == https://registry.example ]]
printf '%s\n' "$name" >>"$INSTALLER_TEST_CALLS"
if [[ "$name" == "$INSTALLER_TEST_FAILURE" ]]; then exit 17; fi
STUB
done
chmod +x "$work/bin/sudo" "$work/scripts/"*.sh
for failure in install-hab.sh hab-sup.service.sh provision.sh none; do
  echo "--- Installer exit status: $failure"
  : >"$work/calls"
  status=0
  (
    cd "$work"
    env -i PATH="$work/bin:/usr/bin:/bin" HAB_LICENSE=accept \
      HAB_AUTH_TOKEN=on-prem-test-token HAB_BLDR_URL=http://test-builder \
      INSTALLER_TEST_FAILURE="$failure" INSTALLER_TEST_CALLS="$work/calls" \
      /bin/bash ./install.sh
  ) >"$work/output" 2>&1 || status=$?
  if [[ "$failure" == none ]]; then
    [[ "$status" == 0 && $(wc -l <"$work/calls") == 3 ]]
  else
    if [[ "$status" != 17 ]]; then
      cat "$work/output"
      echo "Expected exit 17 after $failure failed; got $status" >&2
      exit 1
    fi
    [[ $(tail -n 1 "$work/calls") == "$failure" ]]
  fi
done
echo '--- A failed local backend install propagates its exit status'
sed -n '/^install_nodes() {/,/^}/p' "$repo/scripts/tests/storage-e2e.sh" >"$work/functions"
source "$work/functions"
local_node() { printf '%s\n' "$*" >>"$work/calls"; return 17; }
TEST_LAYOUT=separate-backend
: >"$work/calls"
status=0
install_nodes || status=$?
[[ "$status" == 17 && $(wc -l <"$work/calls") == 1 ]]
grep -q '^install --install-postgresql --install-seaweedfs$' "$work/calls"
echo '--- The live runner dispatches locally and preserves worker failures'
(
  sed -n '/^local_node() {/,/^}/p' "$repo/scripts/tests/storage-e2e.sh" >"$work/functions"
  source "$work/functions"
  script=$work/worker
  cat >"$script" <<'WORKER'
#!/bin/bash
printf '%s\n' "$@"
exit 17
WORKER
  # Invoked by the dynamically loaded local_node function.
  # shellcheck disable=SC2317
  sudo() { "$@"; }
  status=0
  local_node check 'argument with spaces' >"$work/dispatch" || status=$?
  [[ "$status" == 17 ]]
  printf '%s\n' _worker check "$repo" 'argument with spaces' >"$work/expected"
  cmp "$work/expected" "$work/dispatch"
)
echo '--- Installer defaults preserve the standard on-prem HAB_* environment'
(
  for name in read_install_defaults require_test_endpoint; do
    sed -n "/^$name()/,/^[})]/p" "$repo/scripts/tests/storage-e2e.sh"
  done >"$work/functions"
  source "$work/functions"
  HAB_AUTH_TOKEN=on-prem-test-token HAB_BLDR_URL=http://test-builder HAB_ORIGIN=storage-test
  printf 'export HAB_AUTH_TOKEN=registry-test-token\nexport HAB_BLDR_URL=https://registry.example\nexport APP_URL=http://test-builder\nexport SEAWEEDFS_ENDPOINT=http://backend:9000\nexport HAB_ORIGIN=registry-origin\n' >"$work/defaults.env"
  defaults=$(read_install_defaults "$work/defaults.env")
  [[ "$HAB_AUTH_TOKEN" == on-prem-test-token && "$HAB_BLDR_URL" == http://test-builder ]]
  [[ "$HAB_ORIGIN" == storage-test ]]
  mapfile -t defaults <<<"$defaults"
  [[ "${defaults[0]}" == http://test-builder && "${defaults[1]}" == http://backend:9000 ]]
  [[ "${defaults[2]}" == https://registry.example ]]
  if read_install_defaults "$work/missing.env" >"$work/output" 2>&1; then exit 1; fi
  require_test_endpoint "$HAB_BLDR_URL" "${defaults[2]}"
  if require_test_endpoint https://registry.example/ https://registry.example >"$work/output" 2>&1; then exit 1; fi
  if require_test_endpoint https://bldr.habitat.sh/ https://registry.example >"$work/output" 2>&1; then exit 1; fi
)
echo '--- Artifact checks reject corrupt downloads and transport failures'
(
  for name in upload_artifact verify_artifacts; do
    sed -n "/^$name() {/,/^}/p" "$repo/scripts/tests/storage-e2e.sh"
  done >"$work/functions"
  source "$work/functions"
  STATE_DIR=$work/artifact-results
  mkdir -p "$STATE_DIR"
  HAB_ORIGIN=storage-test HAB_AUTH_TOKEN=on-prem-test-token
  HAB_BLDR_URL=http://test-builder auth_header=$work/test-header
  printf 'fixture body\000binary bytes\n' >"$work/artifact.hart"
  printf 'test header\n' >"$auth_header"
  # The actual functions are loaded above; only their network/CLI boundaries are mocked.
  # shellcheck disable=SC2317
  hab() {
    case "$1 $2" in
      'pkg info') printf '{"ident":"storage-test/pkg/1/1","origin":"storage-test","target":"x86_64-linux"}\n' ;;
      'pkg upload') [[ "$HAB_AUTH_TOKEN" == on-prem-test-token && "$HAB_BLDR_URL" == http://test-builder && "$HAB_ORIGIN" == storage-test ]] ;;
      *) return 99 ;;
    esac
  }
  # shellcheck disable=SC2317
  curl() {
    if [[ "$*" != *'/download?'* ]]; then printf 404; return; fi
    local count=0
    if [[ -s "$STATE_DIR/download-attempts" ]]; then count=$(cat "$STATE_DIR/download-attempts"); fi
    count=$((count + 1))
    printf '%s\n' "$count" >"$STATE_DIR/download-attempts"
    case "$download_mode" in
      good) cp "$work/artifact.hart" "$STATE_DIR/download.hart"; printf 200 ;;
      warming)
        if ((count < 3)); then printf 404; return; fi
        cp "$work/artifact.hart" "$STATE_DIR/download.hart"; printf 200 ;;
      corrupt) printf 'corrupted bytes' >"$STATE_DIR/download.hart"; printf 200 ;;
      unavailable) printf 503 ;;
      connection) printf 000; return 7 ;;
      forbidden) printf 403 ;;
      certificate) return 60 ;;
    esac
  }
  # Called by the sourced artifact verifier; avoid real delays in these unit tests.
  # shellcheck disable=SC2317
  sleep() { :; }
  upload_artifact "$work/artifact.hart"
  [[ "$HAB_AUTH_TOKEN" == on-prem-test-token ]]
  download_mode=good
  verify_artifacts >"$work/output"
  download_mode=warming
  : >"$STATE_DIR/download-attempts"
  verify_artifacts 3 >"$work/output" 2>&1
  [[ $(cat "$STATE_DIR/download-attempts") == 3 ]]
  for download_mode in corrupt unavailable connection forbidden certificate; do
    : >"$STATE_DIR/download-attempts"
    if verify_artifacts 3 >"$work/output" 2>&1; then
      echo "Unexpected artifact verification success: $download_mode" >&2
      exit 1
    fi
    case "$download_mode" in
      unavailable|connection) [[ $(cat "$STATE_DIR/download-attempts") == 3 ]] ;;
      *) [[ $(cat "$STATE_DIR/download-attempts") == 1 ]] ;;
    esac
  done
  : >"$STATE_DIR/artifacts.jsonl"
  if verify_artifacts >"$work/output" 2>&1; then
    echo 'Empty artifact evidence was incorrectly accepted.' >&2
    exit 1
  fi
)
echo '--- Storage readiness tolerates startup delays and rejects unavailable storage'
(
  sed -n '/^wait_for_check() {/,/^}/p' "$repo/scripts/tests/storage-e2e.sh" >"$work/functions"
  source "$work/functions"
  STATE_DIR=$work
  attempts=0
  # Invoked indirectly by wait_for_check.
  # shellcheck disable=SC2317
  readiness() { attempts=$((attempts + 1)); [[ "$attempts" -ge 2 ]]; }
  # shellcheck disable=SC2317
  sleep() { :; }
  wait_for_check readiness readiness
  [[ "$attempts" == 2 ]]
  if wait_for_check unavailable false >"$work/output" 2>&1; then
    echo 'Unavailable storage was incorrectly accepted.' >&2
    exit 1
  fi
)
echo '--- CI scenarios seed before migration and stop after failed phases'
(
  sed -n '/^run_scenario() {/,/^}/p' "$repo/scripts/tests/storage-ci.sh" >"$work/ci-functions"
  cat >"$work/ci-scenario" <<'CI_SCENARIO'
#!/bin/bash
set -euo pipefail
source "$1"
scenario=$2 fail_phase=$3 log=$4
bash() {
  [[ "$1" == scripts/tests/storage-e2e.sh ]]
  printf '%s\n' "$2" >>"$log"
  if [[ "$2" == "$fail_phase" ]]; then return 17; fi
}
run_scenario "$scenario"
CI_SCENARIO
  for scenario in fresh upgrade recovery; do
    : >"$work/ci-phases"
    bash "$work/ci-scenario" "$work/ci-functions" "$scenario" '' "$work/ci-phases"
    case "$scenario" in
      fresh) expected=verify-fresh ;;
      upgrade) expected=$'seed\nupgrade' ;;
      recovery) expected=$'seed\nfailure\nrecover' ;;
    esac
    [[ $(cat "$work/ci-phases") == "$expected" ]]
  done
  for fail_phase in seed failure; do
    : >"$work/ci-phases"
    status=0
    bash "$work/ci-scenario" "$work/ci-functions" recovery "$fail_phase" "$work/ci-phases" || status=$?
    [[ "$status" == 17 ]]
    if grep -q '^recover$' "$work/ci-phases"; then
      echo 'CI attempted recovery after an invalid failure scenario.' >&2
      exit 1
    fi
  done
)
echo '--- CI rejects a failed or timed-out token bootstrap'
(
  sed -n '/^wait_for_token() {/,/^}/p' "$repo/scripts/tests/storage-ci.sh" >"$work/ci-functions"
  # shellcheck source=/dev/null
  source "$work/ci-functions"
  token_file="$work/ci-token"
  bootstrap_pid=""
  # shellcheck disable=SC2317
  sleep() { :; }
  if wait_for_token >"$work/output" 2>&1; then
    echo 'CI accepted token provisioning that never completed.' >&2
    exit 1
  fi
  # Reap a real child to test early process termination without guessing a PID.
  (exit 0) &
  bootstrap_pid=$!
  wait "$bootstrap_pid"
  if wait_for_token >"$work/output" 2>&1; then
    echo 'CI accepted an exited bootstrap without a token.' >&2
    exit 1
  fi
  grep -q 'bootstrap exited' "$work/output"
  printf 'synthetic-token' >"$token_file"
  wait_for_token >"$work/output" 2>&1
  [[ ! -s "$work/output" ]]
)
echo '--- CI failure trap prints diagnostics and preserves the original exit status'
(
  for name in stop_bootstrap cleanup; do
    sed -n "/^$name() {/,/^}/p" "$repo/scripts/tests/storage-ci.sh"
  done >"$work/ci-cleanup-functions"
  cat >"$work/ci-cleanup" <<'CI_CLEANUP'
#!/bin/bash
set -euo pipefail
source "$1"
bootstrap_pid="" fixture="" bootstrap_dir=""
scenario=upgrade token_file="$2/missing-token" STATE_DIR=$2
GITHUB_ACTIONS=false
hab() { echo 'service status printed'; }
journalctl() { echo 'Supervisor logs printed'; return 3; }
trap cleanup EXIT
exit 17
CI_CLEANUP
  status=0
  bash "$work/ci-cleanup" "$work/ci-cleanup-functions" "$work" >"$work/output" 2>&1 || status=$?
  [[ "$status" == 17 ]]
  grep -q 'Failure diagnostics: upgrade' "$work/output"
  grep -q 'service status printed' "$work/output"
  grep -q 'Supervisor logs printed' "$work/output"
)
echo 'Installer and live-runner regression tests passed.'
