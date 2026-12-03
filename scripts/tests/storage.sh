#!/bin/bash
# Isolated provisioning checks. No installed services or /hab data are touched.
set -euo pipefail
repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export STORAGE_TEST_REPO=$repo STORAGE_TEST_ROOT=$work
cat >"$work/run" <<'RUNNER'
#!/bin/bash
set -euo pipefail
storage_root=$STORAGE_TEST_ROOT/hab
for function_name in storage_toml_string stop_storage_service start_artifact_storage; do
  sed -n "/^$function_name() {/,/^}/p" "$STORAGE_TEST_REPO/scripts/provision.sh"
done | sed "s|/hab|$storage_root|g" >"$STORAGE_TEST_ROOT/storage-functions"
source "$STORAGE_TEST_ROOT/storage-functions"
BLDR_ORIGIN=habitat BLDR_CHANNEL=test
MINIO_ENDPOINT=http://localhost:9000 MINIO_ACCESS_KEY=source-key MINIO_SECRET_KEY=source-secret MINIO_BUCKET=artifacts
sudo() {
  printf '%s\n' "$*" >>"$STORAGE_TEST_ROOT/commands"
  if [[ "$1" == hab ]]; then
    shift
    if [[ "$1 $2 $3" == 'pkg install habitat/builder-seaweedfs' ]]; then
      [[ "$STORAGE_TEST_MODE" != migration-failure ]] || return 12
      mkdir -p "$storage_root/svc/builder-seaweedfs/var/migration"
      printf '{}\n' >"$storage_root/svc/builder-seaweedfs/var/migration/complete.json"
    elif [[ "$1 $2 $3" == 'pkg exec core/jq-static' ]]; then
      shift 3
      "$@"
    elif [[ "$1 $2 $3" == 'pkg exec habitat/builder-seaweedfs' ]]; then
      [[ "$STORAGE_TEST_MODE" != runtime-failure ]] || return 1
    fi
  elif [[ "$1" == install ]]; then
    command install -m 0640 "${@: -2}"
  else "$@"; fi
}
sleep() { :; }
curl() { [[ "$STORAGE_TEST_MODE" != source-unavailable ]]; }
start_minio() { echo source-started >>"$STORAGE_TEST_ROOT/commands"; }
init_datastore() { :; }
start_datastore() { :; }
set_pg_password() { :; }
configure() { echo configure >>"$STORAGE_TEST_ROOT/commands"; echo seaweedfs >"$storage_root/user/builder-api/config/user.toml"; }
start_frontend() { echo frontend >>"$STORAGE_TEST_ROOT/commands"; }
generate_bldr_keys() { :; }
upload_ssl_certificate() { :; }
# Exercise the real call order, with unrelated datastore/API work stubbed out.
sed -n '/^start_builder() {/,/^}/p' "$STORAGE_TEST_REPO/scripts/provision.sh" >"$STORAGE_TEST_ROOT/start-builder"
source "$STORAGE_TEST_ROOT/start-builder"
start_builder
RUNNER

setup_case() {
  rm -rf "$work/hab"
  : >"$work/commands"
  mkdir -p "$work/hab/sup/default/specs" "$work/hab/user/builder-api/config"
  printf 'original-minio-config\n' >"$work/hab/user/builder-api/config/user.toml"
  touch "$work/hab/sup/default/specs/builder-api.spec" "$work/hab/sup/default/specs/builder-api-proxy.spec"
  if [[ "$1" != fresh ]]; then
    mkdir -p "$work/hab/svc/builder-minio/data" "$work/hab/user/builder-minio/config"
    printf 'original-minio-storage\n' >"$work/hab/svc/builder-minio/data/artifact"
    printf 'original-minio-credentials\n' >"$work/hab/user/builder-minio/config/user.toml"
    touch "$work/hab/sup/default/specs/builder-minio.spec"
  fi
  export STORAGE_TEST_MODE=$1
}

for mode in migration-failure source-unavailable runtime-failure; do
  echo "--- Installer failure preserves MinIO and original API config: $mode"
  setup_case "$mode"
  if bash "$work/run" >"$work/output" 2>&1; then cat "$work/output"; exit 1; fi
  grep -q original-minio-config "$work/hab/user/builder-api/config/user.toml"
  grep -q original-minio-storage "$work/hab/svc/builder-minio/data/artifact"
  grep -q original-minio-credentials "$work/hab/user/builder-minio/config/user.toml"
  if grep -Eq 'configure|frontend|svc unload' "$work/commands"; then cat "$work/commands"; exit 1; fi
done

for mode in success fresh; do
  echo "--- Installer completes storage before changing API config: $mode"
  setup_case "$mode"
  bash "$work/run" >"$work/output" 2>&1
  grep -q seaweedfs "$work/hab/user/builder-api/config/user.toml"
  [[ $(tail -2 "$work/commands") == $'configure\nfrontend' ]]
  grep -q 'bind_port = 9001' "$work/hab/user/builder-seaweedfs/config/user.toml"
  if [[ "$mode" == success ]]; then
    grep -q 'enabled = true' "$work/hab/user/builder-seaweedfs/config/user.toml"
    grep -q 'svc unload habitat/builder-minio' "$work/commands"
    grep -q original-minio-storage "$work/hab/svc/builder-minio/data/artifact"
  else
    grep -q 'enabled = false' "$work/hab/user/builder-seaweedfs/config/user.toml"
    if grep -q source-started "$work/commands"; then exit 1; fi
  fi
done
echo 'Storage provisioning tests passed.'
