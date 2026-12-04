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
for function_name in storage_toml_string stop_storage_service start_artifact_storage start_frontend start_api start_api_proxy start_memcached; do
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
      if [[ ! -f "$storage_root/svc/builder-seaweedfs/var/migration/complete.json" ]]; then
        mkdir -p "$storage_root/svc/builder-seaweedfs/var/migration"
        printf '{}\n' >"$storage_root/svc/builder-seaweedfs/var/migration/complete.json"
        printf '[{"Key":"original-artifact"}]\n' >"$storage_root/svc/builder-seaweedfs/var/migration/source-manifest.json"
      fi
    elif [[ "$1 $2 $3" == 'pkg exec core/jq-static' ]]; then
      shift 3
      "$@"
    elif [[ "$1 $2 $3" == 'pkg exec habitat/builder-seaweedfs' ]]; then
      [[ "$STORAGE_TEST_MODE" != runtime-failure ]] || return 1
      shift 3
      "$@"
    elif [[ "$1 $2" == 'svc stop' || "$1 $2" == 'svc start' ]]; then
      name=${3##*/}
      if [[ "$2" == stop ]]; then desired=down; else desired=up; fi
      printf '%s\n' "$desired" >"$STORAGE_TEST_ROOT/desired-$name"
    elif [[ "$1 $2" == 'svc load' ]]; then
      name=${3##*/}
      # Match Habitat: loading an existing spec preserves its desired state.
      if [[ ! -f "$STORAGE_TEST_ROOT/desired-$name" ]]; then
        printf 'up\n' >"$STORAGE_TEST_ROOT/desired-$name"
      fi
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
  mkdir -p "$work/hab/sup/default/specs" "$work/hab/user/builder-api/config" \
    "$work/hab/svc/builder-seaweedfs/config"
  printf 'up\n' >"$work/desired-builder-api"
  printf 'up\n' >"$work/desired-builder-api-proxy"
  # Run the actual readiness probe against this isolated S3 boundary.
  cat >"$work/hab/svc/builder-seaweedfs/config/hook-helper.sh" <<'HELPER'
load_config() { bucket_name=artifacts; }
s3api() {
  printf 's3api %s\n' "$1" >>"$STORAGE_TEST_ROOT/commands"
  case "$1" in
    head-bucket) return 0 ;;
    get-object) [[ "$STORAGE_TEST_MODE" != artifact-read-failure && "$STORAGE_TEST_MODE" != completed ]] ;;
    *) return 1 ;;
  esac
}
HELPER
  printf 'original-minio-config\n' >"$work/hab/user/builder-api/config/user.toml"
  touch "$work/hab/sup/default/specs/builder-api.spec" "$work/hab/sup/default/specs/builder-api-proxy.spec"
  if [[ "$1" != fresh ]]; then
    mkdir -p "$work/hab/svc/builder-minio/data" "$work/hab/user/builder-minio/config"
    printf 'original-minio-storage\n' >"$work/hab/svc/builder-minio/data/artifact"
    printf 'original-minio-credentials\n' >"$work/hab/user/builder-minio/config/user.toml"
    touch "$work/hab/sup/default/specs/builder-minio.spec"
    if [[ "$1" == completed ]]; then
      mkdir -p "$work/hab/svc/builder-seaweedfs/var/migration"
      printf '{}\n' >"$work/hab/svc/builder-seaweedfs/var/migration/complete.json"
      printf '[{"Key":"deleted-since-migration"}]\n' >"$work/hab/svc/builder-seaweedfs/var/migration/source-manifest.json"
    fi
  fi
  export STORAGE_TEST_MODE=$1
}

for mode in migration-failure source-unavailable runtime-failure artifact-read-failure; do
  echo "--- Installer failure preserves MinIO and original API config: $mode"
  setup_case "$mode"
  if bash "$work/run" >"$work/output" 2>&1; then cat "$work/output"; exit 1; fi
  grep -q original-minio-config "$work/hab/user/builder-api/config/user.toml"
  grep -q original-minio-storage "$work/hab/svc/builder-minio/data/artifact"
  grep -q original-minio-credentials "$work/hab/user/builder-minio/config/user.toml"
  if grep -Eq 'configure|frontend|svc unload' "$work/commands"; then cat "$work/commands"; exit 1; fi
done

for mode in success fresh completed; do
  echo "--- Installer completes storage before changing API config: $mode"
  setup_case "$mode"
  bash "$work/run" >"$work/output" 2>&1
  grep -q seaweedfs "$work/hab/user/builder-api/config/user.toml"
  [[ $(tail -2 "$work/commands") == $'hab svc start habitat/builder-api\nhab svc start habitat/builder-api-proxy' ]]
  [[ $(cat "$work/desired-builder-api") == up ]]
  [[ $(cat "$work/desired-builder-api-proxy") == up ]]
  grep -q '^s3api head-bucket$' "$work/commands"
  grep -q 'bind_port = 9001' "$work/hab/user/builder-seaweedfs/config/user.toml"
  if [[ "$mode" == success ]]; then
    grep -q 'enabled = true' "$work/hab/user/builder-seaweedfs/config/user.toml"
    grep -q 'svc unload habitat/builder-minio' "$work/commands"
    grep -q original-minio-storage "$work/hab/svc/builder-minio/data/artifact"
    grep -q '^s3api get-object$' "$work/commands"
  else
    grep -q 'enabled = false' "$work/hab/user/builder-seaweedfs/config/user.toml"
    if grep -q source-started "$work/commands"; then exit 1; fi
    if grep -q '^s3api get-object$' "$work/commands"; then exit 1; fi
  fi
done

cat >"$work/configure" <<'CONFIGURE'
#!/bin/bash
set -euo pipefail
source "$STORAGE_TEST_REPO/bldr.env.sample"
unset SEAWEEDFS_ACCESS_KEY SEAWEEDFS_SECRET_KEY SEAWEEDFS_BUCKET_NAME
if [[ "$1" == aws ]]; then
  S3_ENABLED=true S3_REGION=us-east-1 S3_ACCESS_KEY=aws-key S3_SECRET_KEY=aws-secret S3_BUCKET=aws-artifacts
  unset MINIO_ACCESS_KEY MINIO_SECRET_KEY MINIO_BUCKET MINIO_ENDPOINT
else
  S3_ENABLED=false MINIO_ACCESS_KEY=minio-key MINIO_SECRET_KEY=minio-secret MINIO_BUCKET=minio-artifacts
  unset S3_REGION S3_ACCESS_KEY S3_SECRET_KEY S3_BUCKET
fi
sed -n '/^configure() {/,/^}/p' "$STORAGE_TEST_REPO/scripts/provision.sh" |
  sed "s|/hab|$STORAGE_TEST_ROOT/configure-hab|g" >"$STORAGE_TEST_ROOT/configure-function"
source "$STORAGE_TEST_ROOT/configure-function"
user_toml_warn() { :; }
configure
CONFIGURE
for backend in aws seaweedfs; do
  echo "--- Configure $backend without the other backend's credentials"
  bash "$work/configure" "$backend"
  config=$work/configure-hab/user/builder-api/config/user.toml
  grep -Fq "backend = \"$backend\"" "$config"
  if [[ "$backend" == aws ]]; then
    grep -Fq 'key_id = "aws-key"' "$config"
    grep -Fq 'secret_key = "aws-secret"' "$config"
    grep -Fq 'bucket_name = "aws-artifacts"' "$config"
    grep -Fq 'endpoint = "us-east-1"' "$config"
  else
    grep -Fq 'key_id = "minio-key"' "$config"
    grep -Fq 'secret_key = "minio-secret"' "$config"
    grep -Fq 'bucket_name = "minio-artifacts"' "$config"
  fi
done
echo 'Storage provisioning tests passed.'
